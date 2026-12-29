# ADR-0056: VM 300 is managed by an Ansible playbook over OpenSSH, and backed up with restic

- Status: accepted
- Date: 2026-12-23
- Plan: `docs/plans/2026-12-23-vm300-as-code.md`

VM 300 (Emo's shared Win10 Pro VM) is described by one playbook, `playbooks/vm300.yml`, applied from the devvm like `playbooks/devvm.yml`: `--check --diff` first, and a nightly `--check` that alerts on drift. Ansible reaches it over Windows' own OpenSSH Server, open to the devvm (10.0.10.10) only, with a key in Vault. The playbook sets native Windows features: local accounts, scheduled tasks, services, firewall rules, Winlogon, registry settings, and installers pinned by SHA-256. Apps the household updates are installed only when missing; the playbook never enforces their version. Apps that must run in a user's desktop session start from elevated logon tasks. Nothing restarts a crashed app; Prometheus alerts at `warning`, so the alert fixer works it. App data goes nightly through restic, from SQL Server dumps and a Volume Shadow Copy, to restic's rest-server in append-only mode on the Proxmox host. The host prunes to 7 daily, 4 weekly and 12 monthly snapshots, and the nightly chain copies the repository to the Synology.

This reverses the October 2026 decision to leave VM 300 without backups (Viktor, 2026-12-23).

## Considered options

- **Active Directory with Group Policy.** Rejected: it needs a domain controller to run for one machine, and Group Policy neither installs these apps nor restores their data.
- **PowerShell DSC.** Rejected: a second configuration system next to Ansible, and DSC 1 on PowerShell 5.1 gets no new features.
- **The Python deployers over the Proxmox guest agent.** Rejected as the owner of machine state: imperative, no `--check`, no drift report. They keep linking and relay releases.
- **robocopy mirror with the Synology's share snapshots for history.** Rejected: about 8 days of history set by the NAS, and each night rewrites whole files.
- **restic pushing straight to the Synology over SMB.** Rejected: every user on VM 300 is a local admin, so any of them, or malware, could delete the repository; and VM 300 would sit outside the 3-2-1 chain.

## Consequences

- VM 300 runs an SSH server. Its firewall rule admits only the devvm.
- VM 300 can add backup snapshots but not delete them. Pruning and the offsite copy run on the Proxmox host.
- Installers that vendors move or remove are kept on the Proxmox host in `/mnt/backup/vm300-installers` and reach VM 300 through the devvm, because an SSH key login on Windows cannot open network shares.
- ansible-core on the devvm moves to a release with official Windows SSH support, for every playbook.
- A restore needs restic and the repository key from Vault; the Synology cannot browse the repository.
- Microinvest TRZ and SQL Server 2014 are not installed by the playbook; their databases are backed up.
- iVMS-4200, Hikvision's LocalServiceComponents, BabyWare and Viber have no unattended install. On a rebuild the playbook stops and lists them as manual steps.

## Amendment, 2026-12-29: the machine is VM 301

VM 301, Windows Server 2025 with RD Session Host (`stacks/windows-server-eval`), took over VM 300's network card, address and SSH host keys (`docs/plans/2026-12-26-vm300-to-server-2025.md`). The decision stands for the new machine: `playbooks/vm300.yml` manages it through the `vm300` inventory group, whose switches are in `playbooks/group_vars/vm300.yml`, and the backup goes to the same restic repository. Microinvest TRZ and SQL Server stayed on VM 300, which is stopped and kept as the fallback.
