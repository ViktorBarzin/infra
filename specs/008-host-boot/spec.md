# Feature Specification: Host boot

**Feature Branch**: `wizard/host-boot-spec`

**Created**: 2026-12-26

**Status**: Approved (every decision settled by Viktor in the grilling session of 2026-12-26)

**Amended 2026-12-30**: the watchdog moved from DSM Task Scheduler on the NAS to a systemd timer on rpi-sofia, which is on the same UPS and LAN (Viktor's decision). Task Scheduler writes run logs and its status database to the NAS disks on every run, so a 5 min task kept them from hibernating. Changed: **watchdog.mode**, **pause.file**, **access.key**, **access.idrac**, **access.secrets**, **issue.redact**, **issue.queue**, the Key Entities and the Assumptions. The behaviour is otherwise the same.

**Input**: A planned R730 restart on 2026-12-26 hung after power-on. The OS answered ping, but Proxmox (`:8006`) and every VM stayed down for 5 h, until Viktor power-cycled the host from the iDRAC GUI. The cause, at about 80% confidence (Forgejo viktor/infra#328, memory #22256): at boot, `thin_check` on the `pve/data` thin pool reads 140.5M chunk mappings (2.86 GiB of metadata) from sdc in about 179 s, inside an initramfs udev worker that udevd kills at its 180 s `event_timeout`. When the kill lands first, `nfs-data` is never activated, `/srv/nfs` has no `nofail`, `local-fs.target` fails and the host enters emergency mode. Every boot since July has taken 197 to 221 s to reach networking.

This feature does two things. Part A removes the race on the host and makes a missing volume degrade the boot instead of stopping it. Part B adds a **Boot watchdog** to the **Power watchdog**: inside a **Boot window** it checks the host, the boot VMs and the Kubernetes nodes, heals each problem once, and keeps a **Boot report** in Slack and Forgejo.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - The R730 boots past the pool check (Priority: P1)

The host restarts, planned or after a power cut. Its boot activates every thin volume well inside the udev timeout and reaches Proxmox.

**Why this priority**: This race is the likely cause of the 5 h outage. Every other story covers what is left after it.

**Independent Test**: The next natural reboot. No reboot is planned for this test.

**Acceptance Scenarios**:

1. **boot.pool-check-fast**: **Given** the host changes are applied, **When** the host next boots, **Then** the kernel log shows the `thin: Data device` line less than 30 s after the kernel starts.
2. **boot.cmdline-timeout**: **Given** the host changes are applied, **When** the host next boots, **Then** `/proc/cmdline` contains `udev.event_timeout=600` and `systemd-analyze` reports a kernel time under 40 s.
3. **boot.volumes-mounted**: **Given** the host changes are applied, **When** the host next boots, **Then** `/srv/nfs`, `/srv/nfs-ssd` and `/mnt/backup` are mounted.
4. **boot.missing-volume-degrades**: **Given** the device of one of those three mounts does not appear, **When** 10 min pass, **Then** that mount fails, the units that need it do not start, and the host still reaches ssh and Proxmox instead of emergency mode.
5. **boot.backup-skips-empty-mount**: **Given** `/mnt/backup` is not mounted, **When** the nightly backup chain starts, **Then** it fails without writing anything under the empty mount point.
6. **boot.snapshots-stay-inactive**: **Given** the PVC snapshots, **When** the host boots, **Then** no snapshot is activated.

---

### User Story 2 - Snapshot restore still works (Priority: P2)

**Why this priority**: Snapshots that no longer activate at boot must still restore.

**Independent Test**: Restore one PVC from an inactive snapshot.

**Acceptance Scenarios**:

1. **snapshot.created-inactive**: **Given** the nightly snapshot run, **When** it creates a snapshot, **Then** the snapshot has autoactivation off.
2. **snapshot.restore-from-inactive**: **Given** a snapshot that is not active, **When** Viktor runs `lvm-pvc-snapshot restore <lv> <snapshot>`, **Then** the restore activates the snapshot first and completes as it did before.

---

### User Story 3 - The host journal survives a reboot (Priority: P1)

**Why this priority**: After the 2026-12-26 hang the failed boot's journal was gone, because it lived in RAM. The boot watchdog's issues need it.

**Independent Test**: Read the previous boot's journal after the next reboot, and run the snoopy queries in `docs/architecture/monitoring.md`.

**Acceptance Scenarios**:

1. **journal.previous-boot-readable**: **Given** the host has rebooted, **When** someone reads the previous boot's journal, **Then** it holds that boot's lines.
2. **journal.snoopy-in-loki**: **Given** a command runs on the host, **When** Viktor queries `{job="pve-journal", identifier="snoopy"}`, **Then** the command's line is there, with secret-shaped values redacted as today.
3. **journal.snoopy-off-disk**: **Given** a command runs on the host, **When** the journal is read, **Then** it holds no snoopy line for that command.

---

### User Story 4 - A hung host boot heals itself (Priority: P1)

The host is On, Proxmox stays silent, and nobody is awake. The boot watchdog power-cycles the host once and says so.

**Why this priority**: On 2026-12-26 one power cycle fixed the hang, and it came 5 h late.

**Independent Test**: The host drill (US9) proves the decision without a power cycle. Go tests cover each branch.

**Acceptance Scenarios**:

1. **watchdog.heals-hung-host**: **Given** iDRAC reported Off and then On, `:8006` has not answered for 15 min since the window opened, and the UPS power-on gate passes, **When** the watchdog runs, **Then** it sends one Redfish ForceRestart and reports it.
2. **watchdog.host-heal-waits-for-ups**: **Given** the same, but the UPS power-on gate does not pass, **When** the watchdog runs, **Then** it sends nothing and reports that the heal waits for the UPS.
3. **watchdog.needs-human-after-restart**: **Given** the watchdog sent a ForceRestart in this window and `:8006` is still silent 15 min later, **When** the watchdog runs, **Then** it reports "needs a human", files an issue, and acts on nothing else in this window.
4. **watchdog.good-boot-quiet**: **Given** `:8006` answers within 15 min of the window opening, **When** the watchdog runs, **Then** it sends no ForceRestart.
5. **watchdog.web-ui-down-not-boot**: **Given** iDRAC says On, `:8006` is silent, and the host's boot ID reads the same as last time, **When** the watchdog runs, **Then** no window opens and it acts on nothing.
6. **watchdog.warm-reboot-hang**: **Given** iDRAC stayed On, `:8006` is silent and the host's boot ID cannot be read, **When** the watchdog runs, **Then** a window opens, and 15 min later the host heal applies as in scenario 1.
7. **watchdog.not-a-boot**: **Given** a window is open and the host's uptime is more than 30 min longer than the window has been open, **When** the watchdog runs, **Then** the window closes as "not a boot" and the watchdog acts on nothing.
8. **watchdog.heals-once-per-hang**: **Given** a window sent its ForceRestart and closed at 2 h with `:8006` and the host's ssh still silent, **When** the watchdog runs again, **Then** no new window opens until the host answers or iDRAC reports Off.
9. **watchdog.guests-answer**: **Given** `:8006` has been silent for 15 min in a window but OPNsense's DNS or Home Assistant's HTTP answers, or the wrapper lists a running boot VM, **When** the watchdog runs, **Then** it sends no ForceRestart, reports "needs a human" and files an issue. If the VMs then go quiet too, the host heal applies 15 min after they went quiet.
10. **watchdog.hang-in-open-window**: **Given** a window is open after the host answered in it, and then `:8006` and the host's ssh have both been silent for 15 min, **When** the watchdog runs, **Then** the host heal applies as in scenario 1.
11. **watchdog.idrac-job**: **Given** the host heal is due and an iDRAC firmware, BIOS or RAID job is running, such as a firmware update in the Lifecycle Controller, **When** the watchdog runs, **Then** it sends no ForceRestart until the job has ended or 45 min have passed, and reports that it waits.
12. **watchdog.slow-boot**: **Given** a window opened when the old boot went silent, and the wrapper later reports a new boot that started less than 15 min ago, **When** `:8006` is still silent, **Then** the host heal waits until 15 min after the new boot started.
13. **watchdog.not-a-network-cut**: **Given** `:8006`, the host's ssh, OPNsense and Home Assistant have all been silent for 15 min, the iDRAC logged no host reset since the host last answered, and the host's kernel does not refuse TCP on :22, **When** the watchdog runs, **Then** it sends no ForceRestart, reports "needs a human: a network cut or a frozen host" once a window, and opens no new window until the host answers, powers Off or shows a reboot.

---

### User Story 5 - Boot VMs and nodes come back (Priority: P1)

**Why this priority**: A host that boots but leaves a VM stopped or hung still takes services down.

**Independent Test**: The VM and node drills (US9).

**Acceptance Scenarios**:

1. **watchdog.starts-stopped-vm**: **Given** Proxmox has answered for 10 min in this window and a boot VM is stopped, **When** the watchdog runs, **Then** it starts that VM.
2. **watchdog.resets-hung-vm**: **Given** a boot VM with the guest agent on whose agent has been silent for 30 min since it last answered in this window, or for 1 h of run time when it has not answered yet, and silent on two runs in a row, **When** the watchdog runs, **Then** it resets that VM, and resumes it if QEMU leaves it paused.
3. **watchdog.resets-hung-agentless-vm**: **Given** OPNsense (VM 100) has not answered DNS on 10.0.20.1:53, or Home Assistant (VM 103) has not answered on :8123, on every run for 15 min, and its VM has run 15 min, **When** the watchdog runs, **Then** it resets that VM.
4. **watchdog.resets-notready-node**: **Given** a Kubernetes node is NotReady on two runs in a row, 30 min after its VM started, **When** the watchdog runs, **Then** it resets that VM.
5. **watchdog.heals-once**: **Given** the watchdog already started or reset a VM, or reset a node's VM, in this window, **When** the same problem is seen again, **Then** it does not act on it again.
6. **watchdog.one-action-per-run**: **Given** two boot VMs are stopped, **When** one run happens, **Then** it starts only the first in boot order, and the next run starts the second.
7. **watchdog.closes-unhealthy**: **Given** a window has been open for 2 h and a boot VM is still stopped, **When** the watchdog runs, **Then** the window closes, and the watchdog reports "needs a human" naming that VM and files an issue.
8. **watchdog.watch-only-outside-window**: **Given** no window is open and a boot VM is stopped, **When** the watchdog runs, **Then** it acts on nothing.
9. **watchdog.vm-hung-twice**: **Given** a boot VM looks hung on one run only, or its agent ping fails because the ssh call failed, **When** the watchdog runs, **Then** it resets nothing.
10. **watchdog.node-reset-cluster-fault**: **Given** more than half the nodes that have a boot VM are NotReady when the node wait ends, **When** the watchdog runs, **Then** it reports a cluster fault once and resets no node's VM.
11. **watchdog.service-vm-ignores-agent**: **Given** OPNsense (VM 100) or Home Assistant (VM 103) has its guest agent on and the agent stays silent, **When** the watchdog runs, **Then** it resets that VM only when its service is silent as in **watchdog.resets-hung-agentless-vm**, after 15 min, and never for the agent alone.

---

### User Story 6 - Hardware work and maintenance windows pause the heals (Priority: P1)

**Why this priority**: A heal during hardware work or a maintenance window would undo the work.

**Independent Test**: Run the watchdog with each pause in place, in a drill window.

**Acceptance Scenarios**:

1. **pause.disable-file-logs-only**: **Given** `/var/lib/powercheck/powercheck.disable` exists on rpi-sofia and a heal is due, **When** the watchdog runs, **Then** it logs and reports what it would do, acts on nothing and files no issue.
2. **pause.window-open-logs-only**: **Given** the maintenance window marker answers 200 and a heal is due, **When** the watchdog runs, **Then** it logs and reports what it would do and acts on nothing.
3. **pause.marker-unreadable-acts**: **Given** the marker cannot be read and a heal is due, **When** the watchdog runs, **Then** it acts, and the report says the marker could not be read.
4. **pause.planned-restart-acts**: **Given** a planned restart with a hold, as in spec 007, **When** a heal is due, **Then** the watchdog acts as usual.

---

### User Story 7 - Viktor follows a boot in one Slack thread (Priority: P2)

**Why this priority**: The thread replaces the restart watcher that the runbook armed by hand, and it covers unplanned boots too.

**Independent Test**: Read the #alerts thread of a drill and of the next real boot.

**Acceptance Scenarios**:

1. **report.one-thread-per-boot**: **Given** a boot, **When** its milestones happen, **Then** each is a reply in one #alerts thread for that boot: power Off and On, Proxmox up, VMs up, nodes Ready, apps released, each heal, and "needs a human".
2. **report.apps-released-once**: **Given** every node with a boot VM is Ready and no namespace carries `downscaler/force-downtime`, **When** the watchdog runs, **Then** it posts "apps released" once.
3. **report.posts-late-milestone**: **Given** Slack cannot be reached or refuses a post, **When** a milestone happens, **Then** the watchdog keeps it and posts it on a later run, in order and with its time.

---

### User Story 8 - Each heal leaves an issue (Priority: P2)

**Why this priority**: A heal hides the fault it fixes. The issue keeps the evidence and dispatches the fixer.

**Independent Test**: The issues filed by the drills (US9), and Go tests with a fake Forgejo.

**Acceptance Scenarios**:

1. **issue.filed-for-heal**: **Given** a heal or a "needs a human", **When** Forgejo answers, **Then** a viktor/infra issue labelled `broken` holds the boot timeline, the failed boot's journal excerpt and the iDRAC lifecycle log for the window.
2. **issue.queued-while-forgejo-down**: **Given** Forgejo does not answer, **When** a heal happens, **Then** the issue waits in a file on the watchdog host and is filed on the first run where Forgejo answers.
3. **issue.comment-on-repeat**: **Given** an open issue for the same failure from an earlier boot, **When** the failure happens again, **Then** the watchdog adds a comment to that issue instead of filing a new one.
4. **issue.redacted**: **Given** a journal line or a Slack milestone holds a token, a password, a JWT, a password in a URL, a secret in JSON, YAML or env form, or a private key, **When** it leaves the watchdog host, **Then** the value is replaced.
5. **issue.app-not-ready**: **Given** 30 min have passed since "apps released" and a Deployment or StatefulSet is not Ready, **When** the watchdog runs, **Then** it files one issue for that workload with its pod status and the command and Loki query that read its logs, with no log lines, and acts on nothing.
6. **issue.app-cap**: **Given** 14 workloads are not Ready at the app check, **When** the watchdog files, **Then** it files 10 issues and one more that lists the other 4.

---

### User Story 9 - Drills prove the watchdog without a real hang (Priority: P2)

**Why this priority**: A watchdog that only acts in a real hang is unproven until it is needed.

**Independent Test**: Each drill on the live estate, one at a time.

**Acceptance Scenarios**:

1. **drill.starts-windows-vm**: **Given** a drill window and Windows10 (VM 300) stopped by hand, **When** the watchdog runs after the VM wait, **Then** it starts VM 300 and reports it as a drill.
2. **drill.resets-suspended-worker**: **Given** a drill window and a worker VM paused with `qm suspend`, **When** the watchdog runs, **Then** it resets and resumes that VM, and the node is Ready again.
3. **drill.host-would-restart**: **Given** a drill window backdated past 15 min, the `:8006` check pointed at a closed port, and a dry run, **When** the watchdog runs, **Then** it logs "would ForceRestart" and sends nothing to the iDRAC.
4. **drill.issues-not-broken**: **Given** a drill heal, **When** its issue is filed, **Then** the title starts with `[drill]`, it has no `broken` label, and the watchdog closes it once filed.
5. **drill.never-power-cycles**: **Given** a drill window without a dry run and the host heal due, **When** the watchdog runs, **Then** it sends no ForceRestart and reports that a drill never power-cycles the host.
6. **drill.gives-way**: **Given** a drill window that read the host's boot ID, **When** `:8006` and the host's ssh both go silent, **Then** the drill window closes and a real window opens.

### Edge Cases

- The first run after deploy has no stored boot ID. It stores the ID and opens no window.
- A boot that the watchdog's own ForceRestart caused continues the open window. Any other new boot while a window is open, such as a power cycle from the iDRAC GUI, closes it and opens a new window with a new thread and fresh limits.
- iDRAC cannot be read: the run skips the boot checks, as the power logic already stops on that error.
- The UPS cannot be read: the power-on gate counts as closed, so the host heal waits for the UPS; the VM and node heals go on.
- The power logic sends an iDRAC reset in a run: that run takes no heal, and the heal waits for the next run.
- While a heal is paused or a dry run, each "would" line is posted once a window, not on every run.
- The API server does not answer: the watchdog has no node or app state, so it resets no node and posts no "nodes Ready". A window that reaches 2 h this way reports "needs a human" with the nodes as unknown.
- The host answers on `:8006` but the ssh wrapper does not: the watchdog cannot see the VMs, so it starts and resets none. The window closes at 2 h with "needs a human".
- A VM reset that Proxmox refuses, for example because a backup holds the VM's lock, still uses that VM's one heal. The report says it failed.
- A boot VM with the guest agent off and no service in **watchdog.vm-hung** is checked only for stopped and paused.
- A power-cut boot has no hold, so "apps released" posts as soon as the nodes are Ready and no namespace carries `downscaler/force-downtime`.
- The Dell Precision is a node but not a VM on the R730. The watchdog never acts on it, and the window does not wait for it.
- Workloads in `p-*` namespaces belong to Cloud and get no app issue.
- A workload at 0 replicas, such as a Sablier app parked at 0, counts as Ready.
- Hardware work with `powercheck.disable` keeps the host Off, so no window opens. When the host comes back On, the window opens paused and only logs "would" lines until the file is removed.
- When rpi-sofia itself is off, there is no watchdog and no report.
- An agent ping that fails because ssh failed or timed out, or that the wrapper answers `unknown` (qm itself slow or failing for another reason), leaves that agent unknown: it is neither healthy nor hung, and the window does not close on it.
- A ForceRestart that the iDRAC refuses 3 times in a window is "needs a human", and does not hold the next window, which tries again.
- The hung boot may keep its journal in RAM, so the ForceRestart loses it and "the previous boot" is the healthy boot before the hang. The wrapper names the boot each excerpt is from, and the issue says when it is the boot before the hang.
- Each wait may end up to 1 min early, so a run that reads the clock a few seconds early does not slip a whole run.
- A heal is written to the state file before it is sent. When the state file cannot be written, the heal is not sent and is not used up, and the report says so.
- The watchdog's own ForceRestart can read as Off for a run. The window and its report go on.
- A drill does not open while a real window is open.
- An issue deleted by hand counts as closed: the next failure files a new one. Only Forgejo's own JSON 404 counts; Traefik's plain-text 404 while Forgejo starts is an outage.
- The iDRAC job list cannot be read, or carries no job states: the host heal goes on, since an unreadable list must not block the heal of a real hang.
- The host's network is cut while the watchdog still reaches the iDRAC: `:8006`, ssh, OPNsense and Home Assistant all go silent. The iDRAC's lifecycle log, which the watchdog reads over the iDRAC's own network port, shows no reset, and the host's kernel does not answer TCP, so it is **watchdog.not-a-network-cut**, not a boot. A host whose kernel froze without a reset looks the same from the watchdog and gets the same "needs a human", not a ForceRestart.
- The 2026-12-26 hang shows both reboot signs: the iDRAC logged the power cycle (SYS1001, SYS1000, SYS1003), and in emergency mode the host's kernel answered TCP with a refusal on :22.
- A shutdown that hangs in a stop job after networking stopped logs no reset until systemd forces the reboot itself (reboot.target's 30 min job timeout), so the host heal applies 15 min after that reset, not 15 min after the silence.
- A link that flaps, or a path that passes a TCP connect but drops larger packets, is no reboot sign: only a refused connect counts, which needs a live kernel with no sshd listening. An in-OS `reboot` is expected to log SYS1003 too; the lifecycle log on 2026-12-26 held none to confirm it (it keeps about 3,300 entries, back to 2026-12-22), so the next in-OS reboot checks it. A warm reboot that hangs before its network comes up and logs no SYS1003 would get "needs a human".

## Requirements *(mandatory)*

### Functional Requirements

**Host (part A)**

- **boot.skip-mappings**: LVM on the host MUST run `thin_check` with `-q --clear-needs-check-flag --skip-mappings`, in the initramfs and after it, and the initramfs of every installed kernel MUST carry that setting.
- **boot.udev-timeout**: The kernel command line of every GRUB entry, recovery modes included, MUST carry `udev.event_timeout=600`.
- **snapshot.no-autoactivate**: Every snapshot that `lvm-pvc-snapshot` creates MUST have autoactivation off. A snapshot whose autoactivation cannot be turned off MUST count as a failure in the run's status.
- **snapshot.existing-off**: Every existing PVC snapshot MUST have autoactivation off (213 snapshots on 2026-12-26, 186 of them in VG `pve`, all with it on). A playbook run MUST turn it off on any PVC snapshot found with it on.
- **snapshot.restore-activates**: `lvm-pvc-snapshot restore` MUST activate the snapshot before it uses it. It MUST swap the LVs only after the node's VM has released the PVC's LV, and MUST stop without swapping when the LV is still in use. (Found in the restore drill of 2026-12-26: the script swapped 5 s after the scale-down while the VM still held the disk, so the new pod got the old data and the script reported success. The detach took 12 to 40 s.) The nightly snapshot run MUST otherwise stay as it is.
- **mount.nofail**: `/srv/nfs`, `/srv/nfs-ssd` and `/mnt/backup` MUST mount with `nofail` and a 10 min device timeout, so that a missing volume fails its own mount and not the boot.
- **mount.backup-guard**: The nightly backup chain and each backup unit that writes under `/mnt/backup` MUST require that mount, so that none writes into an empty mount point. Each unit that copies `/srv/nfs` or `/srv/nfs-ssd` with `--delete` (nfs-mirror, offsite-sync-backup) MUST also require the trees it copies, so that an empty source never empties a copy. nfs-change-tracker MUST require all three, so that it never watches an empty mount point. nfs-server MUST keep its requirement on `/srv/nfs` and `/srv/nfs-ssd`. (Found in the build: `nofail` also stops `local-fs.target` waiting for these mounts, so a unit that uses one without this requirement can start before it.)
- **journal.persistent**: The host journal MUST be kept on disk, at most 256 MB.
- **journal.snoopy-file**: snoopy MUST write to a file in RAM, kept small by size-capped rotation, and not to the journal.
- **journal.snoopy-shipped**: snoopy's lines MUST reach Loki with the labels `job="pve-journal"` and `identifier="snoopy"` and the same secret redaction as today, so that the queries in `docs/architecture/monitoring.md` keep working. The dead-man alert on the host journal (`PveJournalSilent`) MUST watch the journal's own lines, so that snoopy's file cannot hide a journal that stopped shipping.
- **host.declared**: Each host change above MUST be declared in `playbooks/pve-host.yml` or in a script that the repo deploys to the host, and a `--check --diff` run after the apply MUST be a no-op.

**Boot watchdog (part B)**

- **watchdog.mode**: The boot watchdog MUST be a mode of the power watchdog program, run on rpi-sofia by a systemd timer every 5 min that starts no run while one is going. The power logic MUST behave as it does today.
- **watchdog.one-action**: Each run MUST read its state file, check, take at most one action across the power and boot logic, save its state, and exit. A heal MUST be in the saved state before it is sent, and MUST NOT be sent when the state cannot be saved; a heal not sent is not used up. The power logic MUST go first. A run that finds another run still going MUST exit without acting.
- **watchdog.window**: A boot window MUST open on any of: iDRAC power Off then On; a Proxmox boot ID other than the stored one; `:8006` silent while iDRAC says On and the boot ID cannot be read, unless **watchdog.heals-once-per-hang** holds.
- **watchdog.not-a-boot**: The wrapper's boot ID MUST come with the host's uptime. A window, other than a drill, whose host has been up more than 30 min longer than the window has been open MUST close with "not a boot", act on nothing, and end its report without an app check.
- **watchdog.heals-once-per-hang**: A window, other than a drill, that sent its ForceRestart and closes at 2 h with `:8006` and the host's ssh silent MUST stop new windows on silence, until `:8006` or the ssh wrapper answers or iDRAC reports Off. A window whose host heal the UPS gate, a pause, a running job or **watchdog.guests-answer** held back MUST NOT stop them, and a drill window MUST leave the hold as it was.
- **watchdog.not-a-network-cut**: While `:8006` and the host's ssh are both silent, the host heal MUST need a sign that the host rebooted or is up without sshd: a host reset (SYS1000, SYS1001 or SYS1003) in the iDRAC lifecycle log after the mark, ordered by entry number since the iDRAC's clock can jump, or the host's kernel refusing TCP on :22. The kernel probe MUST run before the `:8006` and ssh probes of the same run. A window opened by power Off then On, or by a new boot ID, needs no further sign while `:8006` has not answered, and a drill skips this check. A lifecycle log that cannot be read MUST make the heal wait for the next run, not count as "no reset". Without a sign the watchdog MUST NOT send the ForceRestart, and MUST report "needs a human: a network cut or a frozen host" once a window; when ssh or `:8006` answer again the report no longer holds. A sign that comes later restarts the 15 min host heal wait from that run. A window that closes at 2 h this way MUST stop new windows on silence until the host answers, powers Off or shows a sign; the watchdog MUST keep checking the signs every run while that lasts, reading only the log entries it has not read yet.
- **watchdog.lc-mark**: While the host answers (the ssh wrapper or `:8006`), the watchdog MUST mark the lifecycle log's newest entry at once on a new boot ID, so that boot's own reset is before the mark, and at least every 30 min. A log whose newest entry is numbered below the mark (cleared or reset) MUST count as unreadable and drop the mark. The age of the mark MUST be pushed to Prometheus, and `PowercheckBootLogBlind` MUST fire when it is over 2 h while the host answers.
- **watchdog.guests-held**: A window, other than a drill, that closes at 2 h after **watchdog.guests-answer** with `:8006` and the host's ssh silent and the VMs still answering MUST stop new windows on silence. The watchdog MUST keep probing OPNsense and Home Assistant every run, and the hold MUST end when they go quiet, `:8006` or the ssh wrapper answers, or iDRAC reports Off.
- **watchdog.drill-gives-way**: A drill window that read the host's boot ID MUST close when `:8006` and the host's ssh are both silent, and a real window MUST open.
- **watchdog.window-own-restart**: A boot caused by the watchdog's own ForceRestart MUST continue the open window. The first new boot ID read after the ForceRestart is that boot, also when the window had read no boot ID before it, as in a hang without ssh.
- **watchdog.window-closes**: The window MUST close when `:8006` answers, every boot VM is running and passes the checks of **watchdog.vm-hung** (a VM that has not yet run 15 min can keep the window open, but is not yet hung), and every node that has a boot VM is Ready, or 2 h after it opened.
- **watchdog.window-close-unhealthy**: A window that closes at 2 h with anything not healthy MUST report "needs a human", naming what is not healthy, and file an issue.
- **watchdog.watch-only**: Outside a window the boot logic MUST act on nothing.
- **watchdog.host-heal**: When iDRAC says On and `:8006` has been silent for 15 min since the window opened or since the newest boot the wrapper reported started, whichever is later, or `:8006` and the host's ssh have both been silent for 15 min after the host answered in the window, the watchdog MUST send a Redfish ForceRestart, only if the power logic's power-on gate passes (on mains, charge at or above the power-on threshold, mains stable for the dwell time), and at most once per window. A ForceRestart that the iDRAC refuses with an error status is not done: the next run MUST try again, up to 3 tries a window, and after the third refusal the watchdog MUST report "needs a human" without holding the next window. A request with no answer counts as sent.
- **watchdog.guests-answer**: When the host heal is due but OPNsense answers DNS on 10.0.20.1:53, Home Assistant answers on :8123, or the wrapper lists a running boot VM, the host runs its VMs. The watchdog MUST NOT send the ForceRestart, and MUST report "needs a human" and file an issue once. The VM and node heals go on, also while `:8006` stays silent; VM starts still wait for `:8006`. When the host is silent and its VMs stop answering too, the host heal MUST apply again, 15 min after they went quiet; if they answer again before that, the window MUST go back to guests-answer without a new report. A drill skips this check.
- **watchdog.idrac-job**: When the host heal is due and the iDRAC lists a FirmwareUpdate, BIOSConfiguration or RAIDConfiguration job as Running or Starting, the watchdog MUST NOT send the ForceRestart until the job has ended or 45 min have passed since the watchdog first saw that job running, across windows, and MUST report once that it waits. A job list that cannot be read, or that carries no job states, MUST NOT hold the heal.
- **watchdog.run-slack**: Each wait in **watchdog.host-heal**, **watchdog.needs-human**, **watchdog.vm-start**, **watchdog.vm-hung** and **watchdog.node-reset** MAY end up to 1 min early.
- **watchdog.needs-human**: When `:8006` is still silent 15 min after the watchdog's ForceRestart, or after the newest boot or a new silence that began after it, the watchdog MUST report "needs a human", file an issue, and take no further action in that window.
- **watchdog.vm-start**: A boot VM (`onboot: 1`) that is stopped 10 min after `:8006` first answered in the window MUST be started, at most once per VM per window.
- **watchdog.vm-hung**: A boot VM MUST count as hung when it has run for 15 min since it started or since the watchdog last started or reset it, and any of these holds: QEMU reports it paused; its guest agent is on and the wrapper reports it silent, for 30 min since the agent last answered in this window or since its VM was started or reset, whichever is later, and for 1 h of run time when it has not answered in this window (Windows installs updates before its agent starts, and a guest that restarts itself keeps its QEMU uptime); it is OPNsense (VM 100) and 10.0.20.1 has not answered a DNS query for `localhost` on port 53 (3 tries a run) on any run for 15 min; it is Home Assistant (VM 103) and it has not answered HTTP on port 8123 (2 tries a run) on any run for 15 min. An agent ping whose ssh call fails MUST count as unknown, not silent.
- **watchdog.service-vm-ignores-agent**: OPNsense (VM 100) and Home Assistant (VM 103) MUST be judged by their service in **watchdog.vm-hung** whether or not their guest agent is on: the watchdog MUST NOT ping their agent, count them hung for a silent agent, or keep a window open on it. A firewall that routes is not reset for a dead agent, and a silent one is reset after the service's 15 min, not the agent's 1 h. Both have the agent on since 2026-12-26 for the break-glass host's `qm guest exec`.
- **watchdog.vm-hung-twice**: A VM MUST look hung, and a node NotReady, on two runs in a row before its VM is reset. A run that cannot see the VM's or the node's state breaks the row.
- **watchdog.vm-reset**: A hung boot VM MUST be reset, and then resumed when QEMU leaves it paused, at most once per VM per window.
- **watchdog.node-reset**: A Kubernetes node that is NotReady on two runs in a row, 30 min after its VM started, or after the watchdog last reset that VM, MUST have that VM reset, at most once per node per window. The VM is the boot VM with the node's name. A node with no such VM is never acted on.
- **watchdog.node-reset-cluster-fault**: When more than half the nodes that have a boot VM are NotReady, the watchdog MUST reset no node's VM and MUST report the cluster fault once.
- **watchdog.order**: When more than one heal is due, the run MUST take the first in this order: the host heal, then starts, then VM resets, then node resets, each in boot order.
- **watchdog.drill**: A drill flag MUST open a boot window on demand, optionally backdated, and a dry run flag MUST make the whole run, the power logic included, log and report what it would do and act on nothing. Drill reports MUST say "drill". A dry run in a drill window files the `[drill]` issue of what it would do, so the drill shows the issue path; a dry run outside a drill files none. A drill window MUST NOT send a ForceRestart, with or without a dry run, and a drill MUST NOT open while a real window is open.
- **watchdog.targets**: The `:8006` address MUST be configurable, so that a drill can point it at a closed port.
- **pause.file**: While `/var/lib/powercheck/powercheck.disable` exists on rpi-sofia, the boot logic MUST log and report what it would do, act on nothing and file no issue.
- **pause.window**: While `https://test-failover.viktorbarzin.me/.well-known/maintenance-window` answers 200, the boot logic MUST behave as under **pause.file**.
- **pause.window-unknown**: Any other answer than 200 or 404, or none, MUST NOT pause the boot logic, and the report MUST say that the marker could not be read.
- **pause.not-restarts**: Planned restarts, kured reboots, backups and upgrades MUST NOT pause the boot logic.
- **access.key**: The watchdog MUST reach the Proxmox host as root with its own ssh key, which the host accepts only from rpi-sofia's two addresses (192.168.1.10 wired, 192.168.1.16 on Wi-Fi), only with no pty and no forwarding, and only to run one wrapper.
- **access.wrapper**: The wrapper MUST allow only: reading the host's boot ID and uptime; listing the boot VMs with their name, boot order and whether the guest agent is on, with each one's `qm status` (status, QMP status, uptime) so one call covers them all; `qm status`, `qm start`, `qm reset`, `qm resume` and a guest agent ping of a boot VM, which answers ok, silent (qm says the agent is not running or timed out) or unknown; read-only `kubectl get` of nodes, namespaces, Deployments, StatefulSets and pods; and the boot ID, errors, failed units and emergency-mode cause from the current or previous boot's journal, without snoopy's command lines, each repeated message folded into one line with a count. It MUST refuse and log anything else, the refused command quoted on one line. The host's kubeconfig is the `pve-snapshot-admin` service account, so the ClusterRole `pve-boot-watchdog` (`stacks/proxmox-csi`) gives it the read of nodes and namespaces that the wrapper needs.
- **access.declared**: The key's line in root's `authorized_keys` and the wrapper MUST be declared in `playbooks/pve-host.yml`, in a task file of their own.
- **access.idrac**: iDRAC access MUST use the same account as before, its password read from Vault into the watchdog's environment file.
- **access.secrets**: The ssh private key, the iDRAC password, the Slack credential and the Forgejo token MUST live in Vault and on rpi-sofia readable only by root and the watchdog's own user, written there by the playbook, and never in the repo.
- **report.slack-thread**: Each boot MUST have one thread in #alerts. The thread MUST start with that boot's first milestone.
- **report.milestones**: The thread MUST get: power Off, power On, Proxmox up, VMs up, nodes Ready, "apps released" once no namespace carries `downscaler/force-downtime`, each heal, each heal it would make while paused, "needs a human", and the result of the app check.
- **report.kept-until-posted**: A milestone that was not posted MUST be kept and posted on a later run, in order, with the time it happened. A run MUST stop posting at the first 401, 403 or 429 from Slack and log it.
- **report.retire-watcher**: `scripts/server_safe_poweroff/restart_watch.sh` MUST be removed, and `docs/runbooks/proxmox-host-restart.md` MUST no longer arm a watcher.
- **issue.on-heal**: Each heal and each "needs a human" MUST file a Forgejo viktor/infra issue labelled `broken`, holding the boot timeline, the failed boot's journal excerpt read after the heal (errors, failed units, the emergency-mode cause), and the iDRAC lifecycle log for the window.
- **issue.redact**: Every journal excerpt and Slack milestone MUST pass the secret redaction of the host's Loki shipper, and patterns for passwords in URLs, secrets in JSON, YAML and env form (quoted values whole), bearer tokens, cookies, `curl -u` and `mysql -p` credentials, the user field of a failed Proxmox login, Slack webhooks, Telegram bot tokens, known token prefixes (Vault, GitHub, GitLab, Slack, Tailscale, AWS) and private keys, before it leaves the watchdog host. The repo and its issues are public.
- **issue.queue**: Issues MUST wait in a file on the watchdog host and be filed on the first run where Forgejo answers. A run MUST stop filing at the first 401, 403 or 429 and log it.
- **issue.token**: The Forgejo token MUST be limited to issues.
- **issue.repeat**: The same failure on a later boot MUST add a comment to its open issue. When that issue is closed or deleted (Forgejo's own JSON 404), it MUST file a new one.
- **issue.apps**: 30 min after "apps released", each Deployment or StatefulSet outside the `p-*` namespaces whose Ready replicas are fewer than its replicas MUST get one issue with its pod status and the command and Loki query that read its logs, under **issue.repeat**. It MUST carry no log lines: no pattern list catches every secret an app may log. The watchdog MUST NOT act on apps. Releasing them stays with the Cold-start controller (spec 014).
- **issue.apps-cap**: A boot MUST file at most 10 app issues. When more workloads are not Ready, it MUST file one more issue that lists the rest.
- **issue.drill**: A drill's issues MUST have a title that starts with `[drill]` and no `broken` label, and the watchdog MUST close each one once it is filed.

### Key Entities

- **Power watchdog**: the job on rpi-sofia that powers the R730 off when the UPS runs low and back on when mains and charge are safe.
- **Boot watchdog**: the power watchdog's mode that checks and heals the host, the boot VMs and the nodes inside a boot window.
- **Boot window**: the time from a boot until the host, the boot VMs and the nodes are healthy, at most 2 h. Heals happen only inside it.
- **Boot report**: the Slack thread for one boot, and the issues the boot watchdog files for it.
- **Heal**: one action the boot watchdog takes to fix a problem: a ForceRestart of the host, or a start or reset of one VM.
- **Boot VM**: a VM on the R730 with `onboot: 1`.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.hung-boot-healed-20min**: A boot that hangs with the host On and Proxmox silent is power-cycled within 20 min of power On: a 15 min wait and at most one 5 min run interval.
- **outcome.pool-check-under-30s**: At the next natural boot, the `thin: Data device` kernel line appears less than 30 s after the kernel starts (about 180 s on 2026-12-26).
- **outcome.kernel-under-40s**: At the next natural boot, `systemd-analyze` reports a kernel time under 40 s, `/proc/cmdline` contains `udev.event_timeout=600`, and `/srv/nfs` is mounted.
- **outcome.heals-reported**: Every heal has a reply in its boot's Slack thread and a Forgejo issue or comment. No heal goes unreported in either.
- **outcome.drills-pass**: The three drills in US9 pass on the live estate.
- **outcome.snoopy-queries**: After snoopy moves to its file, the snoopy queries in `docs/architecture/monitoring.md` return the new command lines, redacted.
- **outcome.check-noop**: `ansible-playbook playbooks/pve-host.yml --check --diff` is a no-op after the apply.

## Assumptions

- The root cause is about 80% certain. Part A removes the race. Part B covers the rest, and any other boot hang that leaves the host On.
- rpi-sofia is on the UPS and reaches the iDRAC, the Proxmox host, the UPS's SNMP, 10.0.20.1, Home Assistant and Slack while the R730 boots. It reaches Forgejo only while the cluster is up.
- Home internet does not depend on the R730 (the Sofia Flint resolves through public resolvers), so Slack is reachable during a boot.
- One action per 5 min run is fast enough: a full boot needs a handful of heals at most.
- Out of scope: apps, which spec 007 releases; a hold on unplanned boots, because a power cut gives no time to hold; a drill with a real host power cycle.
