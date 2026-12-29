# Runbook: break-glass host

A Claude Code and T3 server outside Sofia that reaches the Sofia home LAN when
the homelab is down. Plan: `docs/plans/2026-12-26-home-resilience.md`, "The way
in". Stack: `stacks/breakglass`.

```
Viktor's Mac / phone ──tailscale.com tailnet──▶ breakglass (OCI Frankfurt)
                                                  │ T3 on https://breakglass.tail87ee0.ts.net
                                                  │ Claude Code, user breakglass
                                                  ▼ subnet route 192.168.1.0/24
                                         Sofia router 192.168.1.1 (tag:sofia-router, SNAT)
                                                  ▼
                       PVE 192.168.1.127:52222 · iDRAC 192.168.1.4 · NAS 192.168.1.13
```

## What it is

| | |
|---|---|
| VM | OCI Always-Free `VM.Standard.E2.1.Micro` `breakglass`, Frankfurt AD-3, Ubuntu 24.04, 1 GB RAM plus a 2 GB swap file. The second and last free Micro of the tenancy (mx2 is the first). The tenancy is FREE_TIER with no payment method, so it cannot bill |
| Public address | Ephemeral, changes on stop/start. Security list: SSH from the homelab WAN /32 only, nothing else. `terraform output breakglass_public_ip` |
| Tailnet | Viktor's tailscale.com tailnet `tail87ee0.ts.net` (not Headscale). Node `breakglass`, `tag:breakglass`, 100.80.25.95, key expiry off |
| T3 | `t3-serve.service`, `t3 serve` on 127.0.0.1:3773, published by Tailscale Serve at `https://breakglass.tail87ee0.ts.net/`. Not linked to T3 Connect |
| Claude Code | native install in `~breakglass/.local/bin`, signed in with the setup-token below. `~breakglass/.claude/CLAUDE.md` links to `stacks/breakglass/agent/instructions.md` in the repo: where it is, what it reaches, the triage order and what needs Viktor's OK. Its helpers `kube` (kubectl on k8s-master) and `vmexec` (a shell in any VM with a guest agent: every running VM, OPNsense 100 and HA Sofia 103 included from their first cold start after 2026-12-26, when QEMU adds the agent's port) link to `stacks/breakglass/agent/bin/` and go through `qm guest exec` on the Proxmox host, so the cluster is reachable with OPNsense and the devvm down and no cluster credential sits on the VM. T3's project is `~breakglass` ("Break-glass", added by cloud-init with `t3 project add`), so sessions start outside `~/infra`, whose AGENTS.md describes the devvm |
| Infra repo | `~breakglass/infra`, a clone of the public repo from GitHub, git-crypt locked (the scripts it runs are plaintext). Cloud-init clones it; `breakglass-infra-pull.timer` pulls it at boot and once a week, so an edit to the agent's instructions reaches the VM within a week of landing on master; `sudo systemctl start breakglass-infra-pull` pulls at once. The home resilience drill runs from it |
| Other units | `keepalive-cpu` (Oracle idle reclamation), `unattended-upgrades` (reboots at 04:30 UTC when a package needs it), `breakglass-selftest.timer` (07:00 UTC) |

### Tailnet policy

Terraform owns the whole policy (`stacks/breakglass/tailscale.tf`); edits in the
admin console are overwritten.

| From | To |
|---|---|
| `tag:breakglass` | `192.168.1.0/24:*`, `tag:sofia-router:*` |
| `tag:breakglass` | `tag:sofia-pi:*` (rpi-sofia, the second way in) |
| `autogroup:admin` (Viktor's devices) | `tag:breakglass:*` |

`192.168.1.0/24` is auto-approved when `tag:sofia-router` advertises it. Nothing
else is allowed: neither the router nor the Pi can open connections into the
tailnet.

## What it can do

As user `breakglass` on the VM (`~/.ssh/config`):

| Command | Reaches | Credential |
|---|---|---|
| `ssh pve` | root on the Proxmox host, port 52222 | `~/.ssh/pve_root`, `from="192.168.1.1"` |
| `ssh router` | root on the Sofia Flint | `~/.ssh/router_root`, pinned in dropbear by `scripts/sofia-flint/provision.sh` |
| `idrac getsysinfo`, `idrac serveraction powerup` | iDRAC racadm, one command per call | iDRAC user `breakglass` (slot 3): Login and System Control only |
| `ssh -J pve root@10.0.20.1`, `ssh -J pve wizard@10.0.10.10` | OPNsense, devvm | through the Proxmox host |
| `ssh nas` | NAS, through the Proxmox host | your own NAS login |
| `ssh pi` | `pi` on rpi-sofia, over the complex line ("Second way in" below) | `~/.ssh/pi`, `from="100.64.0.0/10"` |
| `ssh pve-via-pi`, `ssh router-via-pi`, `IDRAC_VIA=pi idrac ...` | the same targets, through rpi-sofia | the same keys; PVE accepts `pve_root` from `192.168.1.1` and `192.168.1.10` |

The router source-NATs tailnet traffic to 192.168.1.1, so the LAN hosts need no
route back to the tailnet. Its tailscaled runs with netfilter mode off, so the
SNAT is the router's own rule (`sofia-perimeter`, chain `sofia_tailnet_snat`),
not `--snat-subnet-routes`: both PVE keys accept only 192.168.1.1. The path
works over either of the router's internet lines; a switch between them
costs about 3 s. The home resilience drill (`docs/runbooks/home-resilience-drill.md`)
runs from this VM, because the VM keeps its internet in every case: a
transient unit `sofia-drill-<time>` runs `resilience-drill-ctl.sh run-all`
as `breakglass` and measures this path with `ssh router true` and
`ssh pve-selftest true` every 5 s. It does not use the `pve` key.

### Second way in: rpi-sofia

The router path above depends on the Flint. rpi-sofia (`192.168.1.10`, Pi 3)
is a second tailnet node, `sofia-pi` (`tag:sofia-pi`), whose tailscaled
leaves over the Vermont complex line, so the VM reaches the Pi while the
Flint's routing, Wi-Fi or tailscale is down, or both its internet lines are.

```
breakglass VM ── tailnet ── complex line (2.56.52.209) ── rpi-sofia guestns eth0
                                                              │ veth
                                                         rpi-sofia host ── eth1 ── Flint switch ── R730, iDRAC, NAS
```

- `breakglass-path.service` (`playbooks/rpi-sofia-netmap.yml`, fourth play,
  script `playbooks/files/rpi-sofia/breakglass-path.sh`): tailscaled marks its
  own sockets `0x80000`; rule 5200 sends them to table 41, into netns
  `guestns` over the veth pair; there rule 1041 (`from 10.200.1.1 iif
  veth-guest`) sends them to the complex gateway on `eth0`, where the existing
  MASQUERADE NATs them. Unmarked traffic, the camera DNAT, the NETMAP alias
  and the backup WAN keep their own routes. `breakglass-path.sh status` shows
  it; `tailscale netcheck` on the Pi shows `2.56.52.209`.
- Beyond the Pi, the LAN still runs through the Flint's switch (the R730 is on
  its LAN6, the NAS on LAN8). With the Flint powered off, the VM reaches the
  Pi and nothing behind it; with the Flint up but its routing or tailscale
  broken, `pve-via-pi`, `router-via-pi` and `IDRAC_VIA=pi idrac` work.
- Tested 2026-12-26: with every packet on the Pi's `eth1` and `wlan0` dropped
  for 3 min (the Pi cut off from the Flint), `ssh pi` from the VM worked on
  every try, and `tailscale netcheck` on the Pi showed `2.56.52.209`.
- A reset Pi rejoins with a new `tag:sofia-pi` key (`-replace
  tailscale_tailnet_key.sofia_pi`, then `vault kv patch secret/breakglass
  sofia_pi_authkey=...`, then the playbook) and a `tailscale lock sign` on the
  VM.

## Credentials

Vault `secret/breakglass` holds every value; the VM holds copies at mode 600.

| Key | Use |
|---|---|
| `tailscale_api_token` | Terraform's tailscale provider. Expires 2027-03-26: make a new API key in the admin console and replace the field before then. Only applies need it |
| `sofia_router_authkey` | single-use, pre-authorized `tag:sofia-router` auth key for the router. Spent when the router joined on 2026-12-26; a reset router needs a new one (below) |
| `vm_admin_ssh_private_key`, `_public_key` | `ubuntu` and `breakglass` on the VM. Devvm copy `~/.ssh/breakglass-vm` |
| `viktor_ssh_public_keys` | Viktor's keys, authorized for `breakglass` |
| `pve_root_ssh_private_key`, `_public_key` | root on PVE (`playbooks/pve-host.yml`, tag `breakglass-host`) |
| `pve_selftest_ssh_private_key`, `_public_key` | the self-test's PVE key, forced to `true` |
| `router_root_ssh_private_key`, `_public_key` | root on the router |
| `pi_ssh_private_key`, `_public_key` | `pi` on rpi-sofia, from the tailnet only (`playbooks/rpi-sofia-netmap.yml`) |
| `sofia_pi_authkey` | single-use `tag:sofia-pi` auth key; spent when the Pi joined on 2026-12-26 |
| `idrac_username`, `idrac_password` | the iDRAC user |
| `selftest_gatus_token` | push token for gatus on mx2 |

Pinned host keys are in `~breakglass/.ssh/known_hosts` (from the cloud-init
template).

## Reach it

- **T3:** with the Mac or phone on the tailnet, add the environment
  `https://breakglass.tail87ee0.ts.net/` in T3 and pair it (below).
- **SSH:** `ssh breakglass@breakglass.tail87ee0.ts.net` from a tailnet device, or
  `ssh -i ~/.ssh/breakglass-vm ubuntu@<public ip>` from the devvm (homelab WAN only).
- **Neither works:** OCI console (cloud.oracle.com, region Frankfurt) or the OCI
  app: Compute, Instances, `breakglass`, Reboot. From the devvm:
  `oci compute instance action --action SOFTRESET --instance-id <id>` (id from
  `oci compute instance list --compartment-id <tenancy> --all`). The serial
  console is not a way in: no account on the VM has a password.

## Interactive steps (Viktor)

1. **Join the Mac to the tailnet.** Tailscale app, sign in to tailscale.com with
   the Apple ID account. If the Mac is on Headscale, the Tailscale app switches
   between the two accounts (one at a time). Check: `tailscale status` lists
   `breakglass`.
2. **Pair T3.** From the Mac: `ssh breakglass@breakglass.tail87ee0.ts.net t3 pair --base-dir /home/breakglass/.t3`,
   open the printed `https://breakglass.tail87ee0.ts.net/...` pairing URL in T3.
3. **Claude sign-in** (done 2026-12-26): a 1-year `claude setup-token` in Vault
   `secret/breakglass#claude_oauth_token`, written by cloud-init to
   `/home/breakglass/.config/claude-oauth.env` (mode 600). T3 and the self-test
   read it through `EnvironmentFile`; login shells through
   `/etc/profile.d/30-claude-oauth.sh`. To renew: run `claude setup-token` as
   `breakglass` in tmux, patch the Vault field, rewrite the env file and
   `systemctl restart t3-serve`. Check: `breakglass-selftest --no-push` shows
   `claude: ok`.
4. **Router:** done by `scripts/sofia-flint/provision.sh`
   (`homelab router apply sofia`): it pins
   `router_root_ssh_public_key` in dropbear and runs the router's own
   tailscaled, service `sofia-tailscale` (node `sofia-router`, `100.104.225.3`;
   `docs/architecture/networking.md`, "Tailscale on the home router"). It logs
   in with `sofia_router_authkey` only while the router has no login. After a
   router reset, make a new key first:
   `homelab tf apply breakglass` with `-replace=tailscale_tailnet_key.sofia_router`,
   then `vault kv patch secret/breakglass sofia_router_authkey=<terraform output -raw sofia_router_authkey>`,
   then run `provision.sh`. Check on the router: `sofia-tailscale status`.
5. **Tailnet Lock** is on since 2026-12-26. Its only signing key is the VM's,
   `tlpub:d7acfdc8de1be95b4d0c7e554f0c458fa9b4723691de4e772375bbeb9a7396fd`.
   The router and the VM were signed at init. The two disablement secrets are
   in Vault `secret/breakglass#tailnet_lock_disablement_secrets` and in
   Vaultwarden item `tailscale-tailnet-lock` (`tailscale lock disable
   <secret>` from any node turns the lock off for the whole tailnet).
   - **A new device** (phone, Mac) shows "locked out" until it is signed. Find
     its node key in the admin console or the API, then on the VM:
     `sudo tailscale lock sign nodekey:<...>`.
   - **Add the Mac as a second signing key**, once it has joined and been
     signed: on the Mac `tailscale lock` prints its `tlpub:...`; on the VM
     `sudo tailscale lock add tlpub:<mac>`.
   - **A rebuilt VM** has a new node key and a new lock key, and the old lock
     key is gone with the old disk. Sign the new node from the Mac if the Mac
     is a signing key; otherwise turn the lock off with a disablement secret,
     and init it again from the new VM.

## Self-test and alerts

`breakglass-selftest` (daily at 07:00 UTC, or by hand with `--no-push`) checks
each leg twice and prints one line per leg:

| Leg | Passes when |
|---|---|
| `tailnet` | tailscaled is running |
| `lan-route` | `192.168.1.127` routes via `tailscale0` (router online, route approved) |
| `pve` | `ssh pve-selftest true` works |
| `router` | `ssh router true` works |
| `idrac` | `idrac getsysinfo` prints the power status |
| `pi` | `ssh pi` works and the Pi still routes tailscaled through table 41 |
| `claude` | `claude -p` answers; `skipped-not-signed-in` until step 3 |

The result goes to gatus on mx2, external endpoint `breakglass / daily self-test`
(`stacks/backup-mx/cloud-init.yaml.tftpl`). Gatus posts to Slack `#alerts` on
the first failed run, and when 26 h pass without a result. The error text names
each leg. A history is in `~breakglass/.local/state/breakglass/selftest.log`.

### Alerts

`PVEsshLoginWithBreakglassHostKey` (Loki, `lane=security`, critical) fires on
every Proxmox login with the `pve_root` key, matched by fingerprint
`SHA256:dqZuwwDu+bbhPHahu0QIy+tRS6PA/xZUf5SHESXIBmA`. The source address does
not help: the router's SNAT makes it 192.168.1.1, which
`PVEsshLoginFromUnexpectedIP` allows. The self-test uses its own key, so a
firing alert is a real login. If Viktor did not open Claude, revoke (below).

## Revoke (from a phone)

1. **Tailnet:** login.tailscale.com, Machines, `breakglass`, Remove. This cuts
   every path at once.
2. **PVE key:** over the Flint's break-glass WireGuard (`docs/runbooks/breakglass-ssh.md`),
   `ssh breakglass` (PVE :52222), delete the `breakglass-host->pve-root` and
   `breakglass-host-selftest->pve` lines from `/root/.ssh/authorized_keys.breakglass`.
   Then delete the two entries in `playbooks/pve-host.yml` so the next run does not
   put them back.
3. **iDRAC:** as iDRAC root (password Vault `secret/viktor`
   `monitoring_idrac_password`), in the web UI `https://192.168.1.4` over the
   same WireGuard, or by SSH from the devvm or PVE:
   `racadm set iDRAC.Users.3.Enable Disabled`. To keep the user, change its
   password instead and update Vault `idrac_password`.
4. **Router key:** delete its line from `/etc/dropbear/authorized_keys`, and
   the `breakglass_pub` pin in `scripts/sofia-flint/provision.sh`, or the next
   `homelab router apply sofia` puts it back. To take the router off the tailnet:
   `/etc/init.d/sofia-tailscale stop; /etc/init.d/sofia-tailscale disable`.
5. **OCI:** Compute, Instances, `breakglass`, Stop.

## Rebuild

cloud-init runs on first boot only and `metadata` is in `ignore_changes`, so a
template edit changes nothing live. Mirror a live change into
`cloud-init.yaml.tftpl` in the same session, or rebuild:

1. Remove the old node in the tailscale admin console (or the new one joins as
   `breakglass-1`).
2. `homelab tf apply breakglass` with
   `-replace=tailscale_tailnet_key.vm -replace=oci_core_instance.breakglass`
   (pass through `scripts/tg apply` from `stacks/breakglass`).
3. Wait for `cloud-init status` = done (about 8 minutes), sign Claude in again,
   pair T3 again, and sign the new node key if Tailnet Lock is on.

The PVE, router and iDRAC credentials survive a rebuild: they come from Vault.

## Memory

Measured 2026-12-26 with T3 idle and tailscaled running: 453 MB used, 498 MB
available of 952 MB, 48 MB of swap in use. T3's server is the largest process
(about 210 MB RSS).
